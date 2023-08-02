{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE InstanceSigs #-}
{-# OPTIONS_GHC -Wno-unused-top-binds #-}
module Lib3
    ( evalString
    , emptyFrugalSearch
    , emptyGreedySearch
    , repl
    , parse
    , twoShow ) where

import Control.Applicative (Alternative ((<|>)), (<**>))
import qualified Data.List as List
import Data.List.NonEmpty (NonEmpty (..), (<|))
import qualified Data.Sequence as Sequence
import Data.Sequence (Seq (..))
import qualified Text.Parsec as P
import Data.Functor (($>))
import qualified Data.Functor.Identity
import Data.Foldable (toList)
import Data.Map (Map)
import qualified Data.Map as Map
import System.Console.Isocline (readline)
import qualified Control.Monad.State as MState
import Control.Monad.Trans (lift)

data Object where
    OInt :: Int -> Object
    OSeq :: Seq Object -> Object
    OSym :: String -> Int -> Object
    deriving (Eq, Show)

data Var where
    -- @x/y
    Amalgam :: String -> String -> Var
    -- ?x
    Logical :: String -> Var
    -- !x
    Mutable :: String -> Var
    deriving (Eq, Ord, Show)

data Pattern where
    -- 1
    PObj :: Object -> Pattern
    -- [...]
    PSeq :: Seq Pattern -> Pattern
    -- @x/y, ?x, !x
    PVar :: Var -> Pattern
    -- p . p
    PCat :: Pattern -> Pattern -> Pattern
    -- &x
    PSym :: String -> Pattern
    -- %x
    -- PRef :: String -> Pattern
    deriving (Eq, Show)


data Control a where
    -- a b ...
    C_ALL :: Control a -> Control a -> Control a
    -- a | b | ...
    C_ANY :: Control a -> Control a -> Control a
    -- foo { ... }
    C_DEF :: String -> Control a -> Control a
    -- exe foo
    C_EXE :: String -> Control a
    -- get p
    C_GET :: Pattern -> Control a
    -- { ... }
    C_NEW :: Control a -> Int -> Control a
    -- nop p
    C_NOP :: Pattern -> Control a
    -- a ; b
    C_ONE :: Control a -> Control a -> Control a
    -- set p
    C_SET :: Pattern -> Control a
    -- req foo
    C_REQ :: String -> Control a
    -- %x p
    -- C_REF :: String -> Pattern -> Control a
    deriving (Eq, Show)


class TwoShow a where
    twoShow :: a -> String

instance TwoShow Var where
    twoShow :: Var -> String
    twoShow (Amalgam s1 s2) = "@" ++ s1 ++ "/" ++ s2
    twoShow (Logical s) = "?" ++ s
    twoShow (Mutable s) = "!" ++ s

instance TwoShow Object where
    twoShow :: Object -> String
    twoShow (OInt i) = show i
    twoShow (OSeq xs) = "[" ++ List.intercalate ", " (map twoShow $ toList xs) ++ "]"
    twoShow (OSym s i) = ":" ++ s ++ "#" ++ show i

class StateM a where
    getDef :: String -> a -> Maybe (Control Pattern)
    setDef :: String -> Control Pattern -> a -> a
    getObj :: a -> Object
    setObj :: Object -> a -> a
    getVar :: Var -> a -> Maybe Object
    setVar :: Var -> Object -> a -> a
    newEnv :: a -> a
    oldEnv :: a -> a
    getEnv :: a -> Bindings
    getKey :: a -> Int
    setKey :: Int -> a -> a

class Partitioned f where
    partitions :: f a -> [(f a, f a)]

class Searchable f where
    search :: (b -> f a) -> [b] -> f a

class Mixed f where
    mix :: f a -> f a -> f a

class TwoLogic f where
    pick :: f a -> f a -> f a
    some :: f a -> f a -> f a

instance Mixed [] where
    mix :: [a] -> [a] -> [a]
    mix xs [] = xs
    mix [] ys = ys
    mix (x:xs) (y:ys) = x : y : mix xs ys

instance Mixed Seq where
    mix :: Seq a -> Seq a -> Seq a
    mix xs Empty = xs
    mix Empty ys = ys
    mix (x:<|xs) (y:<|ys) = x :<| y :<| mix xs ys

instance Searchable [] where
    search :: (b -> [a]) -> [b] -> [a]
    search = foldMap


-- Implementation

type Bindings = Map Var Object

type Vocabulary = Map String (Control Pattern)

instance TwoShow Bindings where
    twoShow :: Bindings -> String
    twoShow bs = "{" ++ showEntries bs ++ "}"
        where
            showEntries = List.intercalate ", " . map showEntry . Map.toList
            showEntry (k, v) = twoShow k ++ " = " ++ twoShow v


data State where
    State ::
        { getObject :: Object
        , getVars :: NonEmpty Bindings
        , getDefs :: NonEmpty Vocabulary
        , getId :: Int } -> State
    deriving (Show)


emptyState :: State
emptyState =
    State
        { getObject = OInt 2
        , getVars = Map.empty :| []
        , getDefs = Map.empty :| []
        , getId = 0 }

instance StateM State where
    getDef :: String -> State -> Maybe (Control Pattern)
    getDef s State { getDefs = v :| _ } = Map.lookup s v

    setDef :: String -> Control Pattern -> State -> State
    setDef s c state@State { getDefs = v :| vs } = state { getDefs = Map.insert s c v :| vs }

    getObj :: State -> Object
    getObj = getObject

    setObj :: Object -> State -> State
    setObj o state = state { getObject = o }

    getVar :: Var -> State -> Maybe Object
    getVar v State { getVars = bs :| _ } = Map.lookup v bs
    
    getEnv :: State -> Bindings
    getEnv State { getVars = bs :| _ } = bs

    setVar :: Var -> Object -> State -> State
    setVar v x state@State { getVars = b :| bs } = state { getVars = Map.insert v x b :| bs }

    newEnv :: State -> State
    newEnv state@State { getVars = bs, getDefs = vs } = state { getVars = Map.empty <| bs, getDefs = Map.empty <| vs }

    oldEnv :: State -> State
    oldEnv state@State { getVars = _ :| (b:bs), getDefs = _ :| (v:vs) } = state { getVars = b :| bs, getDefs = v :| vs }
    oldEnv state = state

    getKey :: State -> Int
    getKey = getId

    setKey :: Int -> State -> State
    setKey k state = state { getId = k }


instance Partitioned [] where
    partitions :: [a] -> [([a], [a])]
    partitions xs = zip (List.inits xs) (List.tails xs)


instance Partitioned Seq where
    partitions :: Seq a -> [(Seq a, Seq a)]
    partitions xs = toList $ Sequence.zip (Sequence.inits xs) (Sequence.tails xs)


-- GreedySearch

newtype GreedySearch a = GreedySearch [a]
    deriving
        ( Alternative
        , Applicative
        , Foldable
        , Functor
        , Monad
        , MonadFail
        , Monoid
        , Semigroup
        , Show )

instance Searchable GreedySearch where
    search :: (b -> GreedySearch a) -> [b] -> GreedySearch a
    search = foldMap

instance TwoLogic GreedySearch where
    pick :: GreedySearch a -> GreedySearch a -> GreedySearch a
    pick (GreedySearch []) xs = xs
    pick xs  _ = xs

    some :: GreedySearch a -> GreedySearch a -> GreedySearch a
    some = (<>)

emptyGreedySearch :: GreedySearch State
emptyGreedySearch = GreedySearch [ emptyState ]

-- FrugalSearch

newtype FrugalSearch a = FrugalSearch [a]
    deriving
        ( Applicative
        , Functor
        , Monad
        , MonadFail
        , Show )


instance Mixed FrugalSearch where
    mix :: FrugalSearch a -> FrugalSearch a -> FrugalSearch a
    mix (FrugalSearch xs) (FrugalSearch ys) = FrugalSearch (mix xs ys)


instance TwoLogic FrugalSearch where
    pick :: FrugalSearch a -> FrugalSearch a -> FrugalSearch a
    pick (FrugalSearch []) xs = xs
    pick xs _ = xs

    some :: FrugalSearch a -> FrugalSearch a -> FrugalSearch a
    some = mix


instance Searchable FrugalSearch where
    search :: (b -> FrugalSearch a) -> [b] -> FrugalSearch a
    search _ [] = FrugalSearch []
    search f (x:xs) = mix (f x) (search f xs)


emptyFrugalSearch :: FrugalSearch State
emptyFrugalSearch = FrugalSearch [ emptyState ]

-- Evaluation

evalGet ::
    ( Searchable m
    , Show a
    , StateM a
    , TwoLogic m
    , MonadFail m ) => Pattern -> m a -> m a
evalGet (PObj obj) m = setObj obj <$> m
evalGet (PSeq xs) m = case xs of
    Empty -> setObj (OSeq Empty) <$> m
    (phead :<| ptail) -> do
        state1 <- evalGet phead m
        let ohead = getObj state1
        state2 <- evalGet (PSeq ptail) (pure state1)
        case getObj state2 of
            (OSeq otail) ->
                return $ setObj (OSeq (ohead :<| otail)) state2
            _ -> fail "Object mismatch"

evalGet (PVar v@(Amalgam s _)) m = do
    state1 <- m
    case getDef s state1 of
        Just c -> case c of
            (C_NEW _ key) ->
                checkReturn . eval c . pure $ case getVar v state1 of
                    Just obj ->
                        setObj (OSeq $ Sequence.fromList [getSym, obj]) state1
                    Nothing ->
                        setObj (OSeq $ Sequence.fromList [getSym]) state1
                where
                    getSym = OSym "get" key
                    checkReturn m1 = do
                        state2 <- m1
                        case getObj state2 of
                            OSeq (outSym :<| outValue :<| newValue :<| _)
                                | outSym == getSym -> return . setObj outValue $ setVar v newValue state1
                                | otherwise -> fail "Object mismatch"
                            _ -> fail "Object mismatch"
            _ -> error "Impossible"
        Nothing ->
            fail $ "Definition " ++ s ++ " not found"

evalGet (PVar v) m = do
    state <- m
    case getVar v state of
        Just obj -> return $ setObj obj state
        Nothing -> fail $ "Variable " ++ twoShow v ++ " not found"
evalGet (PCat pXs pYs) m = do
    state1 <- evalGet pXs m
    case getObj state1 of
        OSeq oXs -> do
            state2 <- evalGet pYs (pure state1)
            case getObj state2 of
                OSeq oYs -> return $ setObj (OSeq (oXs <> oYs)) state2
                _ -> fail "Object mismatch"
        _ -> fail "Object mismatch"
evalGet (PSym var) m = do
    state <- m
    let key = getKey state
    setObj (OSym var key) <$> m


evalSet ::
    ( Searchable m
    , Show a
    , StateM a
    , TwoLogic m
    , MonadFail m) => Pattern -> m a -> m a
evalSet (PObj obj) m = do
    state <- m
    if getObj state == obj
        then return state
        else fail $ "Object mismatch (object)" ++ show state
evalSet (PSeq xs) m = case xs of
    Empty -> do
        state <- m
        case getObj state of
            (OSeq Empty) -> return state
            _ -> fail "Object mismatch (empty sequence)"
    (phead :<| ptail) -> do
        state <- m
        case getObj state of
            obj@(OSeq (ohead :<| otail)) ->
                setObj obj
                    <$> evalSet (PSeq ptail) (setObj (OSeq otail)
                    <$> evalSet phead (pure $ setObj ohead state))
            _ -> fail "Object mismatch (non-empty sequence)"
evalSet (PVar v@(Logical _)) m = do
    state <- m
    let x = getObj state
    case getVar v state of
        Just y ->
            if x == y
                then return state
                else fail "Object mismatch (variable)"
        Nothing ->
            return $ setVar v x state
evalSet (PVar v@(Mutable _)) m = do
    state <- m
    return $ setVar v (getObj state) state
evalSet (PVar v@(Amalgam s _)) m = do
    state <- m
    case getDef s state of
        Just c -> case c of
            (C_NEW _ key) ->
                checkReturn . eval c . pure $
                case getVar v state of
                    Just y ->
                        setObj (OSeq $ Sequence.fromList [setSym, y, x]) state
                    Nothing ->
                        setObj (OSeq $ Sequence.fromList [setSym, x]) state
                where
                    x = getObj state
                    setSym = OSym "set" key
                    checkReturn m1 = do
                        state1 <- m1
                        case getObj state1 of
                            OSeq (sym :<| newValue :<| _)
                                | sym == setSym -> return . setObj x $ setVar v newValue state
                                | otherwise -> fail "Object mismatch"
                            _ -> fail "Object mismatch"
            _ -> error "Impossible"
        Nothing ->
            fail $ "Definition " ++ s ++ " not found"
evalSet (PCat pXs pYs) m = do
    state <- m
    let x = getObj state
    case x of
        (OSeq oXs) -> do
            setObj x <$> search (processPartition state) (partitions oXs)
        _ -> fail "Object mismatch (concatenation)"
    where
        processPartition state (a, b) =
            evalSet pYs $ setObj (OSeq b) <$> evalSet pXs (pure $ setObj (OSeq a) state)
evalSet (PSym var1) m = do
    state <- m
    let key1 = getKey state
    case getObj state of
        (OSym var2 key2) ->
            if var1 == var2 && key1 == key2
                then return state
                else fail "Object mismatch (symbol)"
        _ -> fail "Object mismatch (symbol)"

eval ::
    ( MonadFail m
    , Searchable m
    , Show a
    , StateM a
    , TwoLogic m ) => Control Pattern -> m a -> m a
eval (C_ALL a b) m = eval b $ eval a m
eval (C_ANY a b) m = some (eval a m) (eval b m)
eval (C_DEF s b) m = do
    state <- m
    case getDef s state of
        Just _ -> fail $ "Definition " ++ s ++ " already exists"
        Nothing -> return $ setDef s b state
eval (C_EXE s) m = do
    state <- m
    case getDef s state of
        Just c -> eval c (pure state)
        Nothing -> fail $ "Definition " ++ s ++ " not found"
eval (C_GET p) m = evalGet p m
eval (C_NEW a newKey) m = do
    state <- m
    let oldKey = getKey state
    setKey oldKey . oldEnv <$> eval a (pure $ setKey newKey $ newEnv state)
eval (C_NOP _) m = m
eval (C_ONE a b) m = pick (eval a m) (eval b m)
eval (C_REQ _) _ = undefined
eval (C_SET p) m = evalSet p m

-- Parser

type TwoParser a = P.Parsec String Int a

logic :: TwoParser (Control Pattern)
logic = P.try (conjunction <**> (P.spaces *> disjunctionOp <* P.spaces) <*> logic) <|> conjunction
    where
        conjunction = P.try (control <**> conjunctionOp <*> conjunction) <|> control
        conjunctionOp = P.many1 P.space $> C_ALL
        disjunctionOp = (P.char '|' >> return C_ANY) <|> (P.char ';' >> return C_ONE)

control :: TwoParser (Control Pattern)
control =
    P.choice
        [ exeControl
        , patternControl
        , reqControl
        , defControl
        , blockControl ]

blockControl :: TwoParser (Control Pattern)
blockControl = roundBlock <|> curlyBlock

roundBlock :: TwoParser (Control Pattern)
roundBlock = logic `delimitedBy` ('(', ')')

curlyBlock :: TwoParser (Control Pattern)
curlyBlock = C_NEW <$> logic `delimitedBy` ('{', '}') <*> do
    i <- P.getState
    let j = i + 1
    P.putState j
    return j

defControl :: TwoParser (Control Pattern)
defControl = C_DEF <$> name <*> (spaces1 >> curlyBlock)

exeControl :: TwoParser (Control Pattern)
exeControl = (P.string "exe" >> spaces1 >> return C_EXE) <*>  name

reqControl :: TwoParser (Control Pattern)
reqControl = (P.string "req" >> spaces1 >> return C_REQ) <*> name

patternControl :: TwoParser (Control Pattern)
patternControl =
    P.choice
        [ patternControl' C_GET "get"
        , patternControl' C_SET "set"
        , patternControl' C_NOP "nop" ]
    where
        patternControl' f word = f <$> (P.string word *> spaces1 *> patternForm)
        patternForm = pCat <|> patternForm'
        patternForm' =
            P.choice
                [ PVar <$> (amalgam  <|> logical <|> mutable)
                , PSym <$> (P.char ':' *> name)
                , PObj . OInt . read <$> P.many1 P.digit
                , PSeq . Sequence.fromList <$> (elements `delimitedBy` ('[', ']')) ]
        amalgam = Amalgam <$> (P.char '@' *> name) <*> (P.char '/' *> name)
        logical = Logical <$> (P.char '?' *> name)
        mutable = Mutable <$> (P.char '!' *> name)
        pCat = P.try (patternForm' <**> (P.spaces *> pCatOp <* P.spaces) <*> patternForm) <|> patternForm'
        pCatOp = P.char '.' >> return PCat
        elements = P.sepBy patternForm (P.spaces *> P.char ',' *> P.spaces)

spaces1 :: P.ParsecT String u Data.Functor.Identity.Identity ()
spaces1 = P.skipMany1 P.space

delimitedBy:: TwoParser a -> (Char, Char) -> TwoParser a
p `delimitedBy` (c1, c2) = P.char c1 *> P.spaces *> p <* P.spaces <* P.char c2

name :: P.ParsecT String u Data.Functor.Identity.Identity [Char]
name =  P.many1 $ P.choice [ P.alphaNum ,  P.oneOf "_-" ]

parse :: String -> Either P.ParseError (Control Pattern)
parse = P.runParser (logic <* P.eof) 0 ""

-- Parse + Eval

evalString :: (MonadFail m, Searchable m, Show a, StateM a, TwoLogic m) => String -> m a -> Either String (m a)
evalString text m =
    case parse text of
        Right c ->
            Right (eval c m)
        Left parseError ->
            Left (fail . show $ parseError)


type ReplState a = MState.StateT a IO

repl :: (Foldable m, MonadFail m, Searchable m, Show a, StateM a, TwoLogic m) => m a -> IO ()
repl = MState.evalStateT loop
    where
        loop = do
            input <- lift $ readline "Two"
            if input == ":quit"
                then return ()
                else do
                    state <- MState.get
                    case evalString input state of
                        Left err -> do
                            lift $ putStrLn $ "Error: " ++ show err
                            loop
                        Right newState -> do
                            lift $ mapM_ (\s -> do
                                putStr "Object: "
                                putStrLn . twoShow $ getObj s
                                putStr "Variables: "
                                putStrLn . twoShow $ getEnv s
                                return ()
                                ) newState
                            MState.put newState
                            loop