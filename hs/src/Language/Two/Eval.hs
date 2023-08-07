module Language.Two.Eval
    ( eval )
where

import qualified Data.Sequence as Sequence
import Data.Sequence
    (Seq (..))

import Language.Two.AST
    ( Control (..)
    , Object (..) 
    , Pattern (..)
    , Var (..) 
    , repr )

import Language.Two.Environment
    ( Environment
    , getDef
    , getObject
    , getSeed
    , getVar
    , setDef
    , setObject
    , setSeed
    , setVar )

import Language.Two.Logic
    ( Logic (..) )
    
import Language.Two.TypeClasses
    ( partitions
    , search )

import Prelude hiding (any)



eval :: Logic m => Control -> m Environment -> m Environment

eval (CAll a b) m
    = eval b $ eval a m
eval (CAny a b) m
    = any (eval a m) (eval b m)
eval (CDef i c) m
    = do
        env <- m
        maybe
            (pure $ setDef i c env)
            (const . fail $ "Definition " ++ i ++ " already exists")
            (getDef i env)
eval (CExe i) m
    = do
        env <- m
        maybe
            (fail $ "Definition " ++ i ++ " not found")
            (`eval` pure env)
            (getDef i env)
eval (CGet p) m
    = evalGet p m
eval (CNew a s) m
    = do
        env1 <- m
        env2 <- eval a $ pure $ setSeed s env1
        pure $ setSeed (getSeed env1) env2
eval (CNop _) m
    = m
eval (COne a b) m
    = one (eval a m) (eval b m)
eval _ _
    = undefined


evalGet :: Logic m => Pattern -> m Environment -> m Environment

evalGet (PInt i) m
    = setObject (OInt i) <$> m

evalGet (PSeq Empty) m
    = setObject (OSeq Empty) <$> m

evalGet (PSeq (phead :<| ptail)) m
    = do
        env1 <- evalGet phead m
        let ohead = getObject env1
        env2 <- evalGet (PSeq ptail) (pure env1)
        case getObject env2 of
            (OSeq otail) ->
                return $ setObject (OSeq (ohead :<| otail)) env2
            _ ->
                fail "Object mismatch (sequence tail)"

evalGet (PVar v@(Special s _)) m
    = do
        env1 <- m
        case getDef s env1 of
            Just c -> case c of
                (CNew _ i) ->
                    process . (`setObject` env1) . OSeq . Sequence.fromList $
                        case getVar v env1 of
                            Just obj ->
                                [getSym, obj]
                            Nothing ->
                                [getSym]
                    where
                        getSym = OSym "get" i
                        process env = do
                            env2 <- eval c $ pure env
                            case getObject env2 of
                                OSeq (outSym :<| outValue :<| newValue :<| _)
                                    | outSym == getSym ->
                                        pure . setObject outValue $ setVar v newValue env1
                                    | otherwise ->
                                        fail "Object mismatch (special get)"
                                _ -> fail "Object mismatch (special get)"
                _ ->
                    error "Impossible"
            Nothing ->
                fail $ "Definition " ++ s ++ " not found"

evalGet (PVar v) m 
    = do
        env <- m
        case getVar v env of
            Just o ->
                pure $ setObject o env
            Nothing ->
                fail $ "Variable " ++ repr v ++ " not found"
                
evalGet (PCat pXs pYs) m 
    = do
        env1 <- evalGet pXs m
        case getObject env1 of
            OSeq oXs -> do
                env2 <- evalGet pYs (pure env1)
                case getObject env2 of
                    OSeq oYs ->
                        pure $ setObject (OSeq (oXs <> oYs)) env2
                    _ -> 
                        fail "Object mismatch (sequence)"
            _ -> fail "Object mismatch (sequence)"

evalGet _ _
    = undefined


evalSet :: Logic m => Pattern -> m Environment -> m Environment

evalSet (PInt i) m 
    = do
        env <- m
        if getObject env == OInt i
            then return env
            else fail $ "Object mismatch (object)" ++ show env

evalSet (PSeq Empty) m
    = do
        env <- m
        case getObject env of
            (OSeq Empty) ->
                pure env
            _ ->
                fail "Object mismatch (empty sequence)"
                
evalSet (PSeq (phead :<| ptail)) m
    = do
        env <- m
        case getObject env of
            obj@(OSeq (ohead :<| otail)) ->
                setObject obj
                    <$> evalSet (PSeq ptail) (setObject (OSeq otail)
                    <$> evalSet phead (pure $ setObject ohead env))
            _ ->
                fail "Object mismatch (non-empty sequence)"

evalSet (PVar v@(Logical _)) m
    = do
        env <- m
        let x = getObject env
        case getVar v env of
            Just y ->
                if x == y
                    then return env
                    else fail "Object mismatch (variable)"
            Nothing ->
                return $ setVar v x env

evalSet (PVar v@(Mutable _)) m
    = do
        env <- m
        return $ setVar v (getObject env) env

evalSet (PVar v@(Special s _)) m
    = do
        env1 <- m
        case getDef s env1 of
            Just c -> case c of
                (CNew _ i) ->
                    process . (`setObject` env1) . OSeq . Sequence.fromList $
                        case getVar v env1 of
                            Just y ->
                                [setSym, y, x]
                            Nothing ->
                                [setSym, x]
                    where
                        x = getObject env1
                        setSym = OSym "set" i
                        process env = do
                            env2 <- eval c $ pure env
                            case getObject env2 of
                                OSeq (sym :<| newValue :<| _)
                                    | sym == setSym ->
                                        pure . setObject x $ setVar v newValue env2
                                    | otherwise ->
                                        fail "Object mismatch (special set)"
                                _ -> fail "Object mismatch (special set)"
                _ -> error "Impossible"
            Nothing ->
                fail $ "Definition " ++ s ++ " not found"

evalSet (PCat pXs pYs) m = do
    state <- m
    case getObject state of
        x@(OSeq oXs) -> do
            setObject x <$> search (processPartition state) (partitions oXs)
        _ -> fail "Object mismatch (concatenation)"
    where
        processPartition state (a, b) =
            evalSet pYs $ setObject (OSeq b)
                <$> evalSet pXs (pure $ setObject (OSeq a) state)

evalSet (PSym s1) m = do
    state <- m
    let i1 = getSeed state
    case getObject state of
        (OSym s2 i2) ->
            if s1 == s2 && i1 == i2
                then return state
                else fail "Object mismatch (symbol)"
        _ -> fail "Object mismatch (symbol)"